//
//  FileRecordStoreLockTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation
import XCTest
@testable import BLESyncSDK

final class FileRecordStoreLockTests: XCTestCase {
    private func directory() throws -> URL {
        let directory = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func fileNumber(_ name: String, in directory: URL) throws -> Int? {
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)
        return (attributes[.systemFileNumber] as? NSNumber)?.intValue
    }

    func testSecondStoreIsRejectedUntilTheFirstIsReleased() async throws {
        let directory = try directory()
        var first: FileRecordStore? = FileRecordStore(directory: directory)
        _ = try await first?.recover()
        _ = try await first?.commit([.record(makeRecord(1))], deviceCursor: nil)

        let second = FileRecordStore(directory: directory)
        await assertThrows(.locked) { _ = try await second.recover() }

        first = nil
        let actual = try await second.recover().nextPosition
        XCTAssertEqual(actual, position(2))
    }

    func testLockIsHeldThroughEveryCompactionStep() async throws {
        let directory = try directory()
        let probe = LockProbe(directory: directory)
        let store = FileRecordStore(directory: directory, faultHook: probe.hook)
        _ = try await store.recover()
        _ = try await store.commit([.record(makeRecord(1)), .record(makeRecord(2))], deviceCursor: nil)
        _ = try await store.entries(after: nil, limit: 2)
        try await store.markProcessed(through: position(1))

        probe.start()
        try await store.compact()
        let results = probe.stop()

        XCTAssertEqual(Set(results.map(\.operation)), [.open, .read, .write, .sync, .rename, .syncDirectory])
        XCTAssertTrue(results.allSatisfy { $0.result == .locked }, "\(results)")
        let second = FileRecordStore(directory: directory)
        await assertThrows(.locked) { _ = try await second.recover() }
    }

    func testCompactionNeverReplacesTheLockFile() async throws {
        let directory = try directory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        _ = try await store.commit([.record(makeRecord(1)), .record(makeRecord(2))], deviceCursor: nil)
        _ = try await store.entries(after: nil, limit: 2)
        try await store.markProcessed(through: position(1))
        let lockBefore = try fileNumber(FileRecordStore.lockFileName, in: directory)
        let logBefore = try fileNumber(FileRecordStore.fileName, in: directory)

        try await store.compact()

        XCTAssertEqual(try fileNumber(FileRecordStore.lockFileName, in: directory), lockBefore)
        XCTAssertNotEqual(try fileNumber(FileRecordStore.fileName, in: directory), logBefore)
    }

    func testRecoveryWithLeftoverTemporaryFileKeepsTheLockFile() async throws {
        let directory = try directory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        let lockBefore = try fileNumber(FileRecordStore.lockFileName, in: directory)

        await store.simulateTermination()
        try Data([0x01, 0x02]).write(to: directory.appendingPathComponent(FileRecordStore.temporaryFileName))
        let reopened = FileRecordStore(directory: directory)
        _ = try await reopened.recover()

        XCTAssertFalse(temporaryLogExists(in: directory))
        XCTAssertEqual(try fileNumber(FileRecordStore.lockFileName, in: directory), lockBefore)
    }

    func testRepeatedAndFailedRecoveryKeepTheLock() async throws {
        let directory = try directory()
        try writeLog([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], in: directory)
        let store = FileRecordStore(directory: directory)
        await assertThrows(.corrupted) { _ = try await store.recover() }

        let second = FileRecordStore(directory: directory)
        await assertThrows(.locked) { _ = try await second.recover() }
        await assertThrows(.corrupted) { _ = try await store.recover() }

        try writeLog([], in: directory)
        _ = try await store.recover()
        _ = try await store.recover()
        await assertThrows(.locked) { _ = try await second.recover() }
    }
}

/// While started, tries to take the directory lock at every file operation the store reports.
private final class LockProbe: @unchecked Sendable {
    struct Attempt: CustomStringConvertible {
        let operation: Operation
        let result: StoreError?
        var description: String { "\(operation): \(result.map { "\($0)" } ?? "acquired")" }
    }

    enum Operation: Hashable {
        case open, write, read, sync, truncate, syncDirectory, rename, remove
    }

    private let directory: URL
    private let lock = NSLock()
    private var attempts: [Attempt]?

    init(directory: URL) {
        self.directory = directory
    }

    var hook: @Sendable (FileOperation) -> FaultAction {
        { [self] operation in
            record(operation)
            return .proceed
        }
    }

    func start() {
        lock.lock()
        attempts = []
        lock.unlock()
    }

    func stop() -> [Attempt] {
        lock.lock()
        defer {
            attempts = nil
            lock.unlock()
        }
        return attempts ?? []
    }

    private func record(_ operation: FileOperation) {
        lock.lock()
        defer { lock.unlock() }
        guard attempts != nil else { return }
        let result: StoreError?
        do {
            close(try FileRecordStore.acquireLock(in: directory))
            result = nil
        } catch {
            result = error as? StoreError
        }
        attempts?.append(Attempt(operation: Self.operation(operation), result: result))
    }

    private static func operation(_ operation: FileOperation) -> Operation {
        switch operation {
        case .open: return .open
        case .write: return .write
        case .read: return .read
        case .sync: return .sync
        case .truncate: return .truncate
        case .syncDirectory: return .syncDirectory
        case .rename: return .rename
        case .remove: return .remove
        }
    }
}
