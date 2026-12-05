//
//  SyncItems.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

/// Persisted records and loss markers in store order. Delivery is at-least-once: an item not yet
/// marked processed is delivered again to the next consumer and after a restart. One consumer at a time.
public struct SyncItems: AsyncSequence, Sendable {
    public typealias Element = SyncItem

    let delivery: ItemDelivery
    /// Runs after each successful `markProcessed(through:)`.
    let onProcessed: @Sendable () async -> Void

    init(delivery: ItemDelivery, onProcessed: @escaping @Sendable () async -> Void = {}) {
        self.delivery = delivery
        self.onProcessed = onProcessed
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(delivery: delivery)
    }

    /// Marks `item` and every earlier item delivered by this sequence processed.
    /// Throws `SyncError.invalidProcessedItem` for an item from another sequence or an earlier consumer,
    /// an item already processed or not yet returned, or while another acknowledgment is in progress;
    /// `SyncError.persistenceFailed` if the store fails; `CancellationError` if the task is cancelled.
    /// The checkpoint survives normal app termination and restart. A sudden power loss or system crash
    /// can lose a checkpoint the store has not yet synchronized, and those items are then delivered again.
    public func markProcessed(through item: SyncItem) async throws {
        try await delivery.markProcessed(through: item)
        await onProcessed()
    }

    public struct Iterator: AsyncIteratorProtocol {
        let delivery: ItemDelivery
        let token = ConsumerToken()
        var finished = false

        /// Waits for the next item. Returns nil once the task is cancelled. Throws
        /// `SyncError.consumerAlreadyActive` or `SyncError.persistenceFailed`, after which it returns nil.
        public mutating func next() async throws -> SyncItem? {
            guard !finished else { return nil }
            do {
                if let item = try await delivery.next(for: token) { return item }
                finished = true
                return nil
            } catch {
                finished = true
                throw error
            }
        }
    }
}
