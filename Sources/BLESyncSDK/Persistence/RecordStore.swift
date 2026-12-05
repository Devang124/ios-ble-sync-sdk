//
//  RecordStore.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

/// Durable store for deliverable items. A successful `commit` means the batch and its cursor are on disk.
/// `deviceCursor` bytes are opaque; `nil` in `commit` means "no cursor change".
/// Reads are sequential: `entries(after:)` may not skip undelivered positions, and
/// `markProcessed(through:)` only covers positions already delivered. Delivery is at-least-once.
protocol RecordStore: Sendable {
    func recover() async throws -> StoreState
    func commit(_ contents: [SyncItem.Content], deviceCursor: Data?) async throws -> CommitReceipt
    func entries(after position: StorePosition?, limit: Int) async throws -> [SyncItem]
    func markProcessed(through position: StorePosition) async throws
    /// Discards items at or below the durably processed checkpoint. Positions, the cursor,
    /// the checkpoint, and every item still readable are preserved.
    func compact() async throws
}

struct StoreState: Sendable, Equatable {
    let deviceCursor: Data?
    let processedThrough: StorePosition?
    let nextPosition: StorePosition
    let pendingCount: Int
}

struct CommitReceipt: Sendable, Equatable {
    let deviceCursor: Data?
    let lastPosition: StorePosition?
    let pendingCount: Int
    let duplicatesSkipped: Int
}

enum StoreError: Error, Equatable, Sendable {
    case notRecovered
    case unavailable
    /// Another store holds the directory.
    case locked
    case corrupted
    case entryTooLarge
    case positionOverflow
    case invalidReadRequest
    case invalidProcessedPosition
    case io(errno: Int32)
}

extension StorePosition {
    /// Returns the next position after assigning `count` consecutive positions starting at `next`.
    static func advancing(_ next: UInt64, by count: Int) throws -> UInt64 {
        let (result, overflow) = next.addingReportingOverflow(UInt64(count))
        guard !overflow else { throw StoreError.positionOverflow }
        return result
    }
}
