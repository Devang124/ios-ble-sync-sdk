//
//  InMemoryRecordStore.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation
@testable import BLESyncSDK

/// Test store with the same sequencing, cursor, and checkpoint rules as `FileRecordStore`.
/// Everything committed and checkpointed counts as persisted across `reopened()`, so its processed
/// checkpoint is immediately durable and `compact()` discards everything through it.
actor InMemoryRecordStore: RecordStore {
    private struct Storage {
        var items: [SyncItem] = []
        var recordIDs: Set<BLERecord.ID> = []
        var deviceCursor: Data?
        var firstPosition: UInt64
        var nextPosition: UInt64
        var processed: UInt64
    }

    private var storage: Storage
    private var delivered: UInt64
    private var recovered = false
    private var pendingFailure: StoreError?

    init(initialNextPosition: UInt64 = 1) {
        self.init(storage: Storage(
            firstPosition: initialNextPosition,
            nextPosition: initialNextPosition,
            processed: initialNextPosition - 1
        ))
    }

    private init(storage: Storage) {
        self.storage = storage
        delivered = storage.processed
    }

    func reopened() -> InMemoryRecordStore {
        InMemoryRecordStore(storage: storage)
    }

    func failNextCommit(with error: StoreError) {
        pendingFailure = error
    }

    func recover() throws -> StoreState {
        if !recovered {
            recovered = true
            delivered = storage.processed
        }
        return state
    }

    func commit(_ contents: [SyncItem.Content], deviceCursor cursor: Data?) throws -> CommitReceipt {
        guard recovered else { throw StoreError.notRecovered }
        if let failure = pendingFailure {
            pendingFailure = nil
            throw failure
        }

        var accepted: [SyncItem.Content] = []
        var batchIDs: Set<BLERecord.ID> = []
        var duplicates = 0
        for content in contents {
            if case let .record(record) = content,
               storage.recordIDs.contains(record.id) || !batchIDs.insert(record.id).inserted {
                duplicates += 1
                continue
            }
            accepted.append(content)
        }

        if accepted.isEmpty, cursor == nil {
            return receipt(lastPosition: nil, duplicates: duplicates)
        }

        let newNext = try StorePosition.advancing(storage.nextPosition, by: accepted.count)
        for (index, content) in accepted.enumerated() {
            let position = StorePosition(rawValue: storage.nextPosition + UInt64(index))
            storage.items.append(SyncItem(content: content, position: position))
            if case let .record(record) = content {
                storage.recordIDs.insert(record.id)
            }
        }
        if let cursor {
            storage.deviceCursor = cursor
        }
        storage.nextPosition = newNext
        let lastPosition = accepted.isEmpty ? nil : StorePosition(rawValue: newNext - 1)
        return receipt(lastPosition: lastPosition, duplicates: duplicates)
    }

    func entries(after position: StorePosition?, limit: Int) throws -> [SyncItem] {
        guard recovered else { throw StoreError.notRecovered }
        let start = position?.rawValue ?? storage.processed
        guard limit > 0, start >= storage.processed, start <= delivered else {
            throw StoreError.invalidReadRequest
        }

        var items: [SyncItem] = []
        var next = start + 1
        while items.count < limit, next < storage.nextPosition {
            items.append(storage.items[Int(next - storage.firstPosition)])
            next += 1
        }
        if let last = items.last {
            delivered = max(delivered, last.position.rawValue)
        }
        return items
    }

    func markProcessed(through position: StorePosition) throws {
        guard recovered else { throw StoreError.notRecovered }
        guard position.rawValue > storage.processed else { return }
        guard position.rawValue <= delivered else { throw StoreError.invalidProcessedPosition }
        storage.processed = position.rawValue
    }

    func compact() throws {
        guard recovered else { throw StoreError.notRecovered }
        storage.items.removeFirst(Int(storage.processed + 1 - storage.firstPosition))
        storage.firstPosition = storage.processed + 1
        storage.recordIDs = Set(storage.items.compactMap {
            if case let .record(record) = $0.content { return record.id }
            return nil
        })
    }

    private var state: StoreState {
        StoreState(
            deviceCursor: storage.deviceCursor,
            processedThrough: storage.processed == 0 ? nil : StorePosition(rawValue: storage.processed),
            nextPosition: StorePosition(rawValue: storage.nextPosition),
            pendingCount: Int(storage.nextPosition - 1 - storage.processed)
        )
    }

    private func receipt(lastPosition: StorePosition?, duplicates: Int) -> CommitReceipt {
        CommitReceipt(
            deviceCursor: storage.deviceCursor,
            lastPosition: lastPosition,
            pendingCount: Int(storage.nextPosition - 1 - storage.processed),
            duplicatesSkipped: duplicates
        )
    }
}
