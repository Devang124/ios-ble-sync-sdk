//
//  ItemDelivery.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

/// Which delivery, and which consumer claim within it, returned an item.
struct DeliveryStamp: Equatable, Sendable {
    let delivery: UUID
    let consumer: UInt64
}

/// Identifies one iterator and its copies; it lives exactly as long as they do.
final class ConsumerToken: Sendable {}

/// Hands persisted items to one consumer at a time, in store order, at least once, reading at most
/// `batchSize` items ahead of it. Only `markProcessed(through:)` advances the store's checkpoint.
/// Store reads and checkpoint writes never overlap.
actor ItemDelivery {
    nonisolated let id = UUID()
    private let store: RecordStore
    private let batchSize: Int

    private var recovered = false
    private var acknowledged: StorePosition?
    private var acknowledging = false
    /// Fetched from the store but not yet returned by `next()`.
    private var buffer: [SyncItem] = []
    private var fetchedThrough: StorePosition?
    /// The last position returned to the latest consumer.
    private var deliveredThrough: StorePosition?
    /// Cleared when the consumer's iterator is dropped; anything it left behind is cleared by the next claim.
    private weak var consumer: ConsumerToken?
    private var generation: UInt64
    /// Replaced by every `itemsCommitted()`; a reader compares it across its store read.
    private var commitGeneration = UUID()
    private var waiter: CheckedContinuation<Void, Never>?
    private var waitObserver: CheckedContinuation<Void, Never>?

    /// The first consumer gets generation `lastGeneration + 1`; once `UInt64.max` is used, no new consumer is accepted.
    init(store: RecordStore, batchSize: Int = 16, lastGeneration: UInt64 = 0) {
        self.store = store
        self.batchSize = batchSize
        generation = lastGeneration
    }

    nonisolated var items: SyncItems {
        SyncItems(delivery: self)
    }

    /// Called after a commit that added items.
    func itemsCommitted() {
        commitGeneration = UUID()
        wake()
    }

    func next(for token: ConsumerToken) async throws -> SyncItem? {
        try claim(token)
        while true {
            guard consumer === token, !Task.isCancelled else { return end(token) }
            if let acknowledged {
                buffer.removeAll { $0.position <= acknowledged }
            }
            if !buffer.isEmpty {
                let item = buffer.removeFirst()
                deliveredThrough = item.position
                return SyncItem(content: item.content, position: item.position,
                                stamp: DeliveryStamp(delivery: id, consumer: generation))
            }
            if acknowledging {
                await waitForChange()
                continue
            }

            let observed = commitGeneration
            let batch: [SyncItem]
            do {
                try await recoverOnce()
                guard consumer === token, !Task.isCancelled else { return end(token) }
                batch = try await store.entries(after: later(fetchedThrough, acknowledged), limit: batchSize)
            } catch {
                _ = end(token)
                throw SyncError.persistenceFailed
            }
            guard consumer === token, !Task.isCancelled else { return end(token) }
            if let last = batch.last {
                buffer = batch
                fetchedThrough = last.position
            } else if commitGeneration == observed {
                await waitForChange()
            }
        }
    }

    /// For tests: returns once a consumer is registered as waiting.
    func consumerWaits() async {
        guard waiter == nil else { return }
        await withCheckedContinuation { waitObserver = $0 }
    }

    func markProcessed(through item: SyncItem) async throws {
        guard !Task.isCancelled else { throw CancellationError() }
        guard item.stamp == DeliveryStamp(delivery: id, consumer: generation), !acknowledging,
              acknowledged.map({ item.position > $0 }) ?? true,
              deliveredThrough.map({ item.position <= $0 }) ?? false else { throw SyncError.invalidProcessedItem }
        acknowledging = true
        defer {
            acknowledging = false
            wake()
        }
        do {
            try await store.markProcessed(through: item.position)
        } catch {
            throw SyncError.persistenceFailed
        }
        acknowledged = later(acknowledged, item.position)
    }

    // MARK: - Consumer

    /// A new token gets a new generation, so items returned to earlier consumers can no longer be acknowledged.
    private func claim(_ token: ConsumerToken) throws {
        if consumer === token { return }
        guard consumer == nil, generation < .max else { throw SyncError.consumerAlreadyActive }
        wake()
        buffer = []
        fetchedThrough = acknowledged
        deliveredThrough = acknowledged
        generation += 1
        consumer = token
    }

    /// Releases the slot. `deliveredThrough` stays, so the latest consumer's items can still be acknowledged.
    private func end(_ token: ConsumerToken) -> SyncItem? {
        if consumer === token {
            consumer = nil
            buffer = []
        }
        return nil
    }

    private func recoverOnce() async throws {
        guard !recovered else { return }
        let state = try await store.recover()
        if !recovered {
            recovered = true
            acknowledged = later(acknowledged, state.processedThrough)
        }
    }

    /// Suspends until a commit, the end of an acknowledgment, a new claim or cancellation.
    /// Callers re-check their condition in the same actor step, so no wakeup is lost.
    private func waitForChange() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                } else {
                    wake()
                    waiter = continuation
                    waitObserver?.resume()
                    waitObserver = nil
                }
            }
        } onCancel: {
            Task { await self.wake() }
        }
    }

    private func wake() {
        waiter?.resume()
        waiter = nil
    }

    private func later(_ lhs: StorePosition?, _ rhs: StorePosition?) -> StorePosition? {
        guard let lhs, let rhs else { return lhs ?? rhs }
        return max(lhs, rhs)
    }
}
