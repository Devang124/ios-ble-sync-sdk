//
//  PersistenceFixtures.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation
import XCTest
@testable import BLESyncSDK

func makeRecord(_ id: UInt8, boot: UInt8 = 1, payload: [UInt8] = [0xAA]) -> BLERecord {
    BLERecord(
        id: BLERecord.ID(bootID: BootID(rawValue: Data([boot])), recordID: RecordID(rawValue: Data([id]))),
        timestamp: Date(timeIntervalSinceReferenceDate: Double(id)),
        type: RecordType(rawValue: Data([1])),
        payload: Data(payload)
    )
}

func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("BLESyncSDKTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func position(_ value: UInt64) -> StorePosition {
    StorePosition(rawValue: value)
}

func logBytes(in directory: URL) throws -> [UInt8] {
    try [UInt8](Data(contentsOf: directory.appendingPathComponent(FileRecordStore.fileName)))
}

func writeLog(_ bytes: [UInt8], in directory: URL) throws {
    try Data(bytes).write(to: directory.appendingPathComponent(FileRecordStore.fileName))
}

func logEntries(_ bytes: [UInt8]) -> [LogFormat.Entry] {
    var entries: [LogFormat.Entry] = []
    var offset = LogFormat.fileHeader.count
    while case let .entry(entry, end) = LogFormat.parse(bytes, at: offset, maxBodyLength: LogFormat.defaultMaxBodyLength) {
        entries.append(entry)
        offset = end
    }
    return entries
}

func temporaryLogExists(in directory: URL) -> Bool {
    FileManager.default.fileExists(atPath: directory.appendingPathComponent(FileRecordStore.temporaryFileName).path)
}

func assertThrows(
    _ expected: StoreError,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: () async throws -> Void
) async {
    do {
        try await body()
        XCTFail("Expected \(expected)", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? StoreError, expected, file: file, line: line)
    }
}

struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// Scripted faults for `FileRecordStore`, keyed by operation and 1-based call number.
final class FaultPlan: @unchecked Sendable {
    enum Operation: Hashable {
        case open, write, read, sync, truncate, syncDirectory, rename, remove
    }

    private let lock = NSLock()
    private var calls: [Operation: Int] = [:]
    private var actions: [Operation: [Int: FaultAction]] = [:]

    func inject(_ action: FaultAction, on operation: Operation, call: Int) {
        lock.lock()
        defer { lock.unlock() }
        actions[operation, default: [:]][call] = action
    }

    var hook: @Sendable (FileOperation) -> FaultAction {
        { [self] operation in action(for: operation) }
    }

    private func action(for operation: FileOperation) -> FaultAction {
        let key: Operation
        switch operation {
        case .open: key = .open
        case .write: key = .write
        case .read: key = .read
        case .sync: key = .sync
        case .truncate: key = .truncate
        case .syncDirectory: key = .syncDirectory
        case .rename: key = .rename
        case .remove: key = .remove
        }
        lock.lock()
        defer { lock.unlock() }
        let count = calls[key, default: 0] + 1
        calls[key] = count
        return actions[key]?[count] ?? .proceed
    }
}
